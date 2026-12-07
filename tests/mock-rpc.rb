# frozen_string_literal: true

require 'json'
require 'socket'
require 'timeout'

MAX_REQUEST_BYTES = 1 << 20

# Golden calldata checked with eth_abi.encode (one ABI word per line).
SCALAR_DATA = %w[
  0x77e25034
  0000000000000000000000000000000000000000000000000000000000000001
  0000000000000000000000001111111111111111111111111111111111111111
  ffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff80
  ffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff
  00ff410000000000000000000000000000000000000000000000000000000000
  00000000000000000000000000000000000000000000000000000000000000e0
  0000000000000000000000000000000000000000000000000000000000000120
  0000000000000000000000000000000000000000000000000000000000000002
  00ff000000000000000000000000000000000000000000000000000000000000
  0000000000000000000000000000000000000000000000000000000000000000
].join
NESTED_DATA = %w[
  0x53a499c7
  0000000000000000000000000000000000000000000000000000000000000040
  00000000000000000000000000000000000000000000000000000000000001c0
  0000000000000000000000000000000000000000000000000000000000000002
  0000000000000000000000000000000000000000000000000000000000000040
  00000000000000000000000000000000000000000000000000000000000000e0
  0000000000000000000000000000000000000000000000000000000000000060
  0000000000000000000000000000000000000000000000000000000000000001
  0000000000000000000000000000000000000000000000000000000000000002
  0000000000000000000000000000000000000000000000000000000000000001
  4100000000000000000000000000000000000000000000000000000000000000
  0000000000000000000000000000000000000000000000000000000000000060
  0000000000000000000000000000000000000000000000000000000000000003
  0000000000000000000000000000000000000000000000000000000000000004
  0000000000000000000000000000000000000000000000000000000000000000
  0000000000000000000000000000000000000000000000000000000000000000
].join
# Independently signed EIP-1559 transfers: chain 8453, key 1, nonces 0 and 1.
TRANSFER_DATA = 'a9059cbb0000000000000000000000007e5f4552091a69125d5dfcb7b8c2659029395bdf000000000000000000000000000000000000000000000000000000000000002a'
FIELDS = "038901000000000000000182fde894111111111111111111111111111111111111111180b844#{TRANSFER_DATA}c0"
RAW0 = "0x02f8b282210580#{FIELDS}01a0495a7f7e7cd6cf55b7701e63ca6591a91cc4fde8408a551ffa91922026ce7b84a004e48c0188a795bb2e0d4a8820c6af70ddab80ea604f9c75b6ac0f4987357394"
RAW1 = "0x02f8b282210501#{FIELDS}01a0bf8d22647ef0df98f51576a55726916088af910628ec31c489b015f5e930aafca062c664b726eab88f5116969812c7fd8c618d910a48cd0dc5ec449d3b19018833"

# Each entry is [method, params, result], or a response override for a node error.
def scenario(name)
  owner = '0x7e5f4552091a69125d5dfcb7b8c2659029395bdf'
  to = '0x' + '11' * 20
  chain = ['eth_chainId', []]
  nonce = ['eth_getTransactionCount', [owner, 'pending']]
  balance = ['eth_getBalance', [owner, 'latest']]
  call = ->(data, result, sender = nil) {
    tx = {'to' => to, 'data' => data}
    tx['from'] = sender if sender
    ['eth_call', [tx, 'latest'], result]
  }
  case name
  when 'no-requests' then []
  when 'account-state' then [[*chain, '0x2105'], [*nonce, '0xabc'], [*balance, '0x' + 'ff' * 32]]
  when 'two-wallets'
    [[*balance, '0x1'], ['eth_getBalance', ['0x2b5ad5c4795c026514f8317c7a215e218dccd6cf', 'latest'], '0x0']]
  when 'chain-unavailable' then [[*chain, {'error' => {'code' => -32000, 'message' => 'node unavailable'}}]]
  when 'chain-invalid-hex' then [[*chain, '0xzz']]
  when 'chain-overflow' then [[*chain, '0x8000000000000000']]
  when 'nonce-as-number' then [[*nonce, 12]]
  when 'nonce-leading-zero' then [[*nonce, '0x00']]
  when 'nonce-overflow' then [[*nonce, '0xffffffffffffffff']]
  when 'balance-unavailable' then [[*balance, {'http' => 503, 'raw' => 'temporarily unavailable'}]]
  when 'balance-leading-zero' then [[*balance, '0x01']]
  when 'scalar-call' then [call.call(SCALAR_DATA, '0x00aB')]
  when 'nested-call' then [call.call(NESTED_DATA, '0x', owner)]
  when 'large-call'
    data = '0x03cd5167' + format('%064x%064x', 32, 4096) + 'ff' * 4096
    [call.call(data, '0xff')]
  when 'call-odd-length' then [call.call('0x41424344', '0xf')]
  when 'call-invalid-json' then [call.call('0x41424344', {'raw' => 'not JSON'})]
  when 'chain-only' then [[*chain, '0x2105']]
  when 'chain-and-nonce' then [[*chain, '0x2105'], [*nonce, '0x0']]
  when 'consecutive-submissions', 'insufficient-funds', 'short-tx-hash'
    steps = [[*chain, '0x2105'], [*nonce, '0x0']]
    case name
    when 'consecutive-submissions'
      steps + [
        ['eth_sendRawTransaction', [RAW0], '0x60ec18c05c10ff7bddf5b23cbe8cbcb3259f3e11bce49f1d5901abcd4e7862ad'],
        call.call('0x' + TRANSFER_DATA, '0x00', owner),
        ['eth_sendRawTransaction', [RAW1], '0xc8c591d751730f8ef873aca9350f8015829569bd96b479935e30b0b1cb7f9d4b'],
      ]
    when 'insufficient-funds'
      steps + [['eth_sendRawTransaction', [RAW0], {'error' => {'code' => -32000, 'message' => 'insufficient funds'}}]]
    when 'short-tx-hash' then steps + [['eth_sendRawTransaction', [RAW0], '0x1234']]
    end
  else raise "unknown scenario: #{name}"
  end
end

def serve(socket, steps)
  headers = socket.gets("\r\n\r\n", MAX_REQUEST_BYTES)
  raise 'incomplete HTTP headers' unless headers&.end_with?("\r\n\r\n")
  request_line, *lines = headers.split("\r\n")
  raise "expected POST /rpc, got #{request_line}" unless request_line.match?(%r{\APOST /rpc HTTP/1\.[01]\z})
  fields = lines.to_h do |line|
    name, value = line.split(':', 2)
    [name.downcase, value.strip]
  end
  media_type = fields['content-type'].to_s.split(';').first
  raise 'expected JSON content' unless media_type && media_type.strip.casecmp('application/json').zero?
  length = Integer(fields.fetch('content-length'), 10)
  raise 'invalid request length' unless length.between?(1, MAX_REQUEST_BYTES)
  body = socket.read(length)
  raise 'incomplete request body' unless body && body.bytesize == length

  request = JSON.parse(body)
  id = request.fetch('id')
  raise 'invalid JSON-RPC envelope' unless request['jsonrpc'] == '2.0' && (id.is_a?(Integer) || id.is_a?(String))
  actual = request.fetch_values('method', 'params')
  raise "unexpected request: #{actual.inspect}" if steps.empty?
  method, params, reply = steps.shift
  raise "expected #{[method, params].inspect}\nreceived #{actual.inspect}" unless actual == [method, params]

  reply = {'result' => reply} unless reply.is_a?(Hash)
  status = reply.fetch('http', 200)
  response = reply.fetch('raw') { JSON.generate(reply.merge('jsonrpc' => '2.0', 'id' => id)) }
  socket.write("HTTP/1.1 #{status} RPC\r\nContent-Type: application/json\r\nContent-Length: #{response.bytesize}\r\nConnection: close\r\n\r\n")
  socket.write(response)
end

begin
  steps = scenario(ARGV.fetch(0))
  TCPServer.open('127.0.0.1', 0) do |server|
    puts "http://127.0.0.1:#{server.addr[1]}/rpc"
    STDOUT.flush
    Timeout.timeout(10) do
      loop do
        # The runner closes stdin when the client exits. Drain queued requests
        # first so an extra request after the last expected reply still fails.
        ready = IO.select([server, STDIN]).first
        break unless ready.include?(server)
        client = server.accept
        begin
          serve(client, steps)
        ensure
          client.close
        end
      end
    end
    raise "missing request: #{steps.first.take(2).inspect}" unless steps.empty?
  end
rescue Timeout::Error
  abort 'RPC case did not finish within 10 seconds'
rescue StandardError => e
  abort "RPC fixture: #{e.message}"
end
