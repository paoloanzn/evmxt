# frozen_string_literal: true

# Loopback JSON-RPC node for the black-box tests. Standard library only.
#
# Usage: ruby mock-rpc.rb EXCHANGES COMMAND [ARG...]
#
# Runs COMMAND with RPC_URL pointing at this server and exits with its status.
# EXCHANGES holds one JSON object per line (blank and # lines are skipped),
# each describing one request the command must send, in order, and the reply:
#
#   {"method":"eth_chainId","params":[],"result":"0x2105"}
#   {"method":"eth_chainId","params":[],"error":{"code":-32000,"message":"down"}}
#   {"method":"eth_chainId","params":[],"http_status":500}
#   {"method":"eth_chainId","params":[],"body":"not json"}
#
# A "*" anywhere in params matches any value; the Nth match replaces "$N"
# inside a string result. Every request must be an HTTP POST of a JSON-RPC 2.0
# object with Content-Type application/json; the reply echoes its id.
# An unexpected, malformed or missing request makes this script exit 98 after
# the command, with the reason on stderr, so the case fails.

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

def serve(client, exchanges, served, failures)
  method, headers, body = read_request(client)
  return if method.nil?

  request = JSON.parse(body) rescue nil
  problem =
    if method != "POST" then "expected POST, got #{method}"
    elsif !headers["content-type"].to_s.start_with?("application/json")
      "expected Content-Type application/json, got #{headers['content-type'].inspect}"
    elsif !request.is_a?(Hash) || request["jsonrpc"] != "2.0" || !request.key?("id")
      "expected a JSON-RPC 2.0 request object, got #{body.inspect}"
    end
  exchange = exchanges[served.size]
  captures = []
  problem ||= "unexpected request #{served.size + 1}: #{body}" if exchange.nil?
  problem ||= "request #{served.size + 1} differs:\n  expected: " \
              "#{JSON.generate(exchange.slice('method', 'params'))}\n  actual:   #{body}" unless
    match(exchange.slice("method", "params"), request.slice("method", "params"), captures)
  if problem
    failures << problem
    return reply(client, 500, "{}")
  end

  served << exchange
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
listener = Thread.new do
  loop do
    client = server.accept
    begin
      serve(client, exchanges, served, failures)
    rescue StandardError => e
      failures << "mock error: #{e.class}: #{e.message}"
    ensure
      client.close
    end
  end
end

pid = spawn({ "RPC_URL" => "http://127.0.0.1:#{server.addr[1]}/" }, *command)
_, status = Process.wait2(pid)
listener.kill
server.close

missing = exchanges.drop(served.size)
failures << "#{missing.size} expected request(s) never arrived, first: #{JSON.generate(missing.first)}" if missing.any? && failures.empty?
unless failures.empty?
  failures.each { |failure| warn "mock-rpc: #{failure}" }
  exit MOCK_FAILURE
end
exit(status.exitstatus || 128 + status.termsig)
