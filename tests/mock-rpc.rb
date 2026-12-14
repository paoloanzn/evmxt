# frozen_string_literal: true

# Loopback node for the kernel tests: JSON-RPC over HTTP and JSON messages
# over WebSocket, on one port. Standard library only.
#
# Usage: ruby mock-rpc.rb EXCHANGES COMMAND [ARG...]
#
# Runs COMMAND with RPC_URL (http://) and WS_URL (ws://) pointing at this
# server and exits with its status. EXCHANGES holds one JSON object per line
# (blank and # lines are skipped), each describing one request the command
# must send, in order, and the reply. A JSON-RPC request over HTTP:
#
#   {"method":"eth_chainId","params":[],"result":"0x2105"}
#   {"method":"eth_chainId","params":[],"error":{"code":-32000,"message":"down"}}
#   {"method":"eth_chainId","params":[],"http_status":500}
#   {"method":"eth_chainId","params":[],"body":"not json"}
#
# Every such request must be an HTTP POST of a JSON-RPC 2.0 object with
# Content-Type application/json; the reply echoes its id.
#
# A text message over WebSocket, answered with any number of text messages,
# each a JSON value or, under "text", raw text. "ping" sends a ping before
# the replies, "frames" splits each reply into that many frames, and "close"
# then closes the connection:
#
#   {"message":{"method":"post","id":"*","request":{}},"replies":[{"id":"$1"}]}
#   {"message":{"method":"ping"},"replies":[{"text":"not json"}],"close":true}
#   {"message":{"method":"ping"},"replies":[{"a":1}],"ping":true,"frames":3}
#
# A "*" anywhere in params or message matches any value; the Nth match
# replaces "$N": a string that is exactly "$N" becomes the matched value, and
# "$N" inside a longer string becomes its text. (In an HTTP result, "$N" is
# replaced inside strings only.) The client may open WebSocket connections
# at any time; they are not exchanges.
# An unexpected, malformed or missing request makes this script exit 98 after
# the command, with the reason on stderr, so the case fails.

require "base64"
require "digest/sha1"
require "json"
require "socket"

MOCK_FAILURE = 98

def match(expected, actual, captures)
  if expected == "*"
    captures << actual
    true
  elsif expected.is_a?(Hash)
    actual.is_a?(Hash) && expected.keys.sort == actual.keys.sort &&
      expected.all? { |key, value| match(value, actual[key], captures) }
  elsif expected.is_a?(Array)
    actual.is_a?(Array) && expected.size == actual.size &&
      expected.zip(actual).all? { |e, a| match(e, a, captures) }
  else
    expected == actual
  end
end

def read_request(client)
  request_line = client.gets("\r\n") or return nil
  headers = {}
  while (line = client.gets("\r\n")) && line != "\r\n"
    name, value = line.chomp("\r\n").split(":", 2)
    headers[name.downcase] = value.to_s.strip
  end
  if headers["expect"]&.casecmp?("100-continue")
    client.write("HTTP/1.1 100 Continue\r\n\r\n")
  end
  body = client.read(headers.fetch("content-length", "0").to_i)
  [request_line.split(" ").first, headers, body]
end

def reply(client, status, body)
  reason = { 200 => "OK", 500 => "Internal Server Error" }.fetch(status, "Status")
  client.write("HTTP/1.1 #{status} #{reason}\r\nContent-Type: application/json\r\n" \
               "Content-Length: #{body.bytesize}\r\nConnection: close\r\n\r\n#{body}")
end

def substitute(value, captures)
  case value
  when /\A\$(\d)\z/ then captures[Regexp.last_match(1).to_i - 1]
  when String then value.gsub(/\$(\d)/) { captures[Regexp.last_match(1).to_i - 1].to_s }
  when Array then value.map { |item| substitute(item, captures) }
  when Hash then value.transform_values { |item| substitute(item, captures) }
  else value
  end
end

# One WebSocket frame from the client: [fin, opcode, payload]. A client
# masks every frame it sends.
def read_frame(client)
  head = client.read(2) or return nil
  fin = head.getbyte(0) & 0x80 != 0
  opcode = head.getbyte(0) & 0x0f
  raise "unmasked frame from the client" if head.getbyte(1) & 0x80 == 0

  length = head.getbyte(1) & 0x7f
  length = client.read(2).unpack1("n") if length == 126
  length = client.read(8).unpack1("Q>") if length == 127
  mask = client.read(4).bytes
  payload = client.read(length).bytes.each_with_index.map { |byte, i| byte ^ mask[i % 4] }
  [fin, opcode, payload.pack("C*")]
end

# One unmasked frame from the server, final unless `fin` is false.
def write_frame(client, opcode, payload, fin: true)
  length = payload.bytesize
  head = [(fin ? 0x80 : 0) | opcode].pack("C")
  head += if length < 126 then [length].pack("C")
          elsif length < 65_536 then [126, length].pack("Cn")
          else [127, length].pack("CQ>")
          end
  client.write(head + payload.b)
end

# The client's text messages until it closes: answer pings, check each
# message against the next exchange, and send that exchange's replies.
def serve_websocket(client, headers, exchanges, served, failures, lock)
  key = headers["sec-websocket-key"].to_s
  accept = Base64.strict_encode64(Digest::SHA1.digest(key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"))
  client.write("HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n" \
               "Sec-WebSocket-Accept: #{accept}\r\n\r\n")
  text = +""
  while (frame = read_frame(client))
    fin, opcode, payload = frame
    case opcode
    when 8 then return write_frame(client, 8, "")
    when 9 then write_frame(client, 10, payload)
    when 10 then next
    when 0, 1
      text << payload
      next unless fin

      message = text
      text = +""
      exchange = nil
      accepted = false
      captures = []
      lock.synchronize do
        exchange = exchanges[served.size]
        expected = exchange&.slice("message")
        actual = { "message" => (JSON.parse(message) rescue message) }
        if exchange.nil?
          failures << "unexpected request #{served.size + 1}: #{message}"
        elsif !exchange.key?("message") || !match(expected, actual, captures)
          failures << "request #{served.size + 1} differs:\n  expected: " \
                      "#{JSON.generate(exchange.slice('method', 'params', 'message'))}\n  actual:   #{message}"
        else
          served << exchange
          accepted = true
        end
      end
      return write_frame(client, 8, "") unless accepted

      write_frame(client, 9, "mock") if exchange["ping"]
      exchange.fetch("replies", []).each do |reply|
        reply = substitute(reply, captures)
        body = reply.is_a?(Hash) && reply.key?("text") ? reply["text"] : JSON.generate(reply)
        parts = body.b.chars.each_slice((body.bytesize.to_f / exchange.fetch("frames", 1)).ceil).map(&:join)
        parts = [""] if parts.empty?
        parts.each_with_index do |part, i|
          write_frame(client, i.zero? ? 1 : 0, part, fin: i == parts.size - 1)
        end
      end
      return write_frame(client, 8, "") if exchange["close"]
    else
      raise "unexpected opcode #{opcode} from the client"
    end
  end
end

def serve(client, exchanges, served, failures, lock)
  method, headers, body = read_request(client)
  return if method.nil?
  return serve_websocket(client, headers, exchanges, served, failures, lock) if
    method == "GET" && headers["upgrade"].to_s.casecmp?("websocket")

  request = JSON.parse(body) rescue nil
  problem =
    if method != "POST" then "expected POST, got #{method}"
    elsif !headers["content-type"].to_s.start_with?("application/json")
      "expected Content-Type application/json, got #{headers['content-type'].inspect}"
    elsif !request.is_a?(Hash) || request["jsonrpc"] != "2.0" || !request.key?("id")
      "expected a JSON-RPC 2.0 request object, got #{body.inspect}"
    end
  exchange = nil
  captures = []
  lock.synchronize do
    exchange = exchanges[served.size]
    problem ||= "unexpected request #{served.size + 1}: #{body}" if exchange.nil?
    problem ||= "request #{served.size + 1} differs:\n  expected: " \
                "#{JSON.generate(exchange.slice('method', 'params', 'message'))}\n  actual:   #{body}" unless
      match(exchange.slice("method", "params"), request.slice("method", "params"), captures)
    if problem
      failures << problem
    else
      served << exchange
    end
  end
  return reply(client, 500, "{}") if problem

  return reply(client, exchange.fetch("http_status", 200), exchange["body"]) if exchange.key?("body")

  response = { "jsonrpc" => "2.0", "id" => request["id"] }
  if exchange.key?("error")
    response["error"] = exchange["error"]
  else
    result = exchange["result"]
    result = result.gsub(/\$(\d)/) { captures[Regexp.last_match(1).to_i - 1].to_s } if result.is_a?(String)
    response["result"] = result
  end
  reply(client, exchange.fetch("http_status", 200), JSON.generate(response))
end

exchanges_path, *command = ARGV
abort "usage: ruby mock-rpc.rb EXCHANGES COMMAND [ARG...]" if exchanges_path.nil? || command.empty?
exchanges = File.readlines(exchanges_path, chomp: true)
                .reject { |line| line.strip.empty? || line.start_with?("#") }
                .map { |line| JSON.parse(line) }

server = TCPServer.new("127.0.0.1", 0)
served = []
failures = []
lock = Mutex.new
# A WebSocket connection stays open while other requests arrive, so each
# connection has its own thread.
clients = []
listener = Thread.new do
  loop do
    client = server.accept
    clients << Thread.new(client) do |connection|
      serve(connection, exchanges, served, failures, lock)
    rescue StandardError => e
      lock.synchronize { failures << "mock error: #{e.class}: #{e.message}" }
    ensure
      connection.close
    end
  end
end

port = server.addr[1]
pid = spawn({ "RPC_URL" => "http://127.0.0.1:#{port}/", "WS_URL" => "ws://127.0.0.1:#{port}/ws" }, *command)
_, status = Process.wait2(pid)
listener.kill
clients.each(&:kill)
server.close

missing = exchanges.drop(served.size)
failures << "#{missing.size} expected request(s) never arrived, first: #{JSON.generate(missing.first)}" if missing.any? && failures.empty?
unless failures.empty?
  failures.each { |failure| warn "mock-rpc: #{failure}" }
  exit MOCK_FAILURE
end
exit(status.exitstatus || 128 + status.termsig)
