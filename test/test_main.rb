# frozen_string_literal: true

# ─── Coverage (must start before loading main.rb) ─────────────────────────────
unless defined?(Coverage) && Coverage.running?
  require 'coverage'
  Coverage.start
end

# ─── Dependencies ─────────────────────────────────────────────────────────────
require 'rspec'
require 'rspec/core/formatters/base_formatter'
require 'open3'
require 'fileutils'
require 'tmpdir'
require 'stringio'

MAIN_RB      = File.expand_path('../main.rb', __dir__)
PROJECT_ROOT = File.dirname(MAIN_RB)

require MAIN_RB

# main.rb guards `require 'colored'`; when the gem is not installed locally,
# provide no-op color helpers so the color calls in main.rb still work.
COLOR_METHODS = %i[red green yellow blue].freeze
unless COLOR_METHODS.all? { |m| ''.respond_to?(m) }
  class String
    COLOR_METHODS.each { |m| define_method(m) { self } unless method_defined?(m) }
  end
end

# ─── Custom Formatter ─────────────────────────────────────────────────────────
class ReadableFormatter < RSpec::Core::Formatters::BaseFormatter
  RSpec::Core::Formatters.register(
    self,
    :example_group_started,
    :example_group_finished,
    :example_passed,
    :example_failed,
    :example_pending,
    :dump_summary
  )

  PASS  = "\e[32;1m[ PASS ]\e[0m"
  FAIL  = "\e[31;1m[ FAIL ]\e[0m"
  ERROR = "\e[31;1m[ERROR ]\e[0m"
  SKIP  = "\e[33;1m[ SKIP ]\e[0m"

  DIVIDER     = "\e[90m#{'─' * 72}\e[0m"
  DIVIDER_FAT = "\e[90m#{'═' * 72}\e[0m"

  def initialize(output)
    super
    @depth    = 0
    @failures = []
    @counts   = { passed: 0, failed: 0, pending: 0 }
  end

  # Top-level describe groups cycle through distinct colors
  GROUP_COLORS = [
    "\e[34;1m",  # bold blue
    "\e[35;1m",  # bold magenta
    "\e[36;1m",  # bold cyan
    "\e[33;1m",  # bold yellow
  ].freeze

  def example_group_started(notification)
    group = notification.group
    if group.parent_groups.size <= 1
      output.puts if @depth.zero?
      color = GROUP_COLORS[@depth % GROUP_COLORS.size]
      output.puts "  #{color}#{group.description}\e[0m"
    else
      output.puts "    #{'  ' * (@depth - 1)}\e[90m▸ \e[0m\e[37m#{group.description}\e[0m"
    end
    @depth += 1
  end

  def example_group_finished(_notification)
    @depth -= 1 if @depth > 0
  end

  def example_passed(notification)
    @counts[:passed] += 1
    print_example(PASS, notification.example)
  end

  def example_failed(notification)
    @counts[:failed] += 1
    ex    = notification.example
    exc   = ex.execution_result.exception
    badge = exc.is_a?(RSpec::Expectations::ExpectationNotMetError) ? FAIL : ERROR
    print_example(badge, ex)
    @failures << notification
  end

  def example_pending(notification)
    @counts[:pending] += 1
    ex = notification.example
    output.puts "    #{'  ' * [0, @depth - 1].max}#{SKIP}  #{ex.description}"
  end

  def dump_summary(notification)
    output.puts
    output.puts DIVIDER_FAT

    unless @failures.empty?
      output.puts "\n  \e[1;31mFailures:\e[0m\n"
      @failures.each_with_index do |n, i|
        ex  = n.example
        exc = ex.execution_result.exception
        output.puts "  \e[1m#{i + 1}) #{ex.full_description}\e[0m"
        exc.message.lines.first(6).each do |line|
          output.puts "     \e[31m#{line.rstrip}\e[0m"
        end
        output.puts "     \e[90m# #{ex.location}\e[0m"
        output.puts
      end
      output.puts DIVIDER
    end

    t   = notification.examples.size
    p   = @counts[:passed]
    f   = @counts[:failed]
    s   = @counts[:pending]
    sec = format('%.3fs', notification.duration)

    parts = ["\e[32m#{p} passed\e[0m"]
    parts << "\e[31m#{f} failed\e[0m"  if f > 0
    parts << "\e[33m#{s} pending\e[0m" if s > 0

    overall = f.zero? ? "\e[32;1m✔  All #{t} tests passed\e[0m" : "\e[31;1m✖  #{f} of #{t} tests failed\e[0m"
    output.puts "\n  #{overall}"
    output.puts "  #{parts.join('  |  ')}  \e[90m(#{sec})\e[0m"
    output.puts DIVIDER_FAT
  end

  private

  def print_example(badge, example)
    indent = '  ' * [0, @depth - 1].max
    time   = format('%.3fs', example.execution_result.run_time)
    output.puts "    #{indent}#{badge}  #{example.description}  \e[90m(#{time})\e[0m"
  end
end

# ─── Helpers ──────────────────────────────────────────────────────────────────

GLOBALS = %i[
  $file $file_name $extension $username $password $project_id $company_id
  $env_file_path $each_api_max_retry_count $end_time $ent_base_url
].freeze

REQUIRED_ENV = %w[
  AC_TESTINIUM_APP_PATH AC_TESTINIUM_USERNAME AC_TESTINIUM_PASSWORD AC_TESTINIUM_PROJECT_ID
  AC_ENV_FILE_PATH AC_TESTINIUM_MAX_API_RETRY_COUNT AC_TESTINIUM_TIMEOUT
].freeze

# Build a real Net::HTTPResponse subclass instance with a preloaded body, so
# `case res when Net::HTTPSuccess` in main.rb matches as in production.
def http_response(klass, code, body)
  res = klass.new('1.1', code.to_s, 'message')
  res.instance_variable_set(:@body, body)
  res.instance_variable_set(:@read, true)
  res
end

def ok(body)            = http_response(Net::HTTPOK, 200, body.is_a?(String) ? body : body.to_json)
def unauthorized(body)  = http_response(Net::HTTPUnauthorized, 401, body.to_json)
def bad_request(body)   = http_response(Net::HTTPBadRequest, 400, body.to_json)
def server_error(body)  = http_response(Net::HTTPInternalServerError, 500, body.to_json)

# Set the globals main.rb normally assigns inside its `__FILE__` guard.
def configure_globals(overrides = {})
  {
    '$file' => '/nonexistent/MyApp.apk',
    '$file_name' => 'MyApp.apk',
    '$extension' => '.apk',
    '$username' => 'user',
    '$password' => 'pass',
    '$project_id' => '42',
    '$company_id' => '7',
    '$env_file_path' => nil,
    '$each_api_max_retry_count' => 2,
    '$end_time' => DateTime.now + 1,
    '$ent_base_url' => nil
  }.merge(overrides).each { |k, v| eval("#{k} = v") } # rubocop:disable Security/Eval
end

RSpec.configure do |config|
  # Capture stdout/stderr per example (formatter output keeps the real stream).
  config.around do |example|
    saved_globals = GLOBALS.to_h { |g| [g, eval(g.to_s)] } # rubocop:disable Security/Eval
    orig_out, orig_err = $stdout, $stderr
    $stdout = StringIO.new
    $stderr = StringIO.new
    begin
      example.run
    ensure
      $stdout, $stderr = orig_out, orig_err
      saved_globals.each { |g, v| eval("#{g} = v") } # rubocop:disable Security/Eval
    end
  end

  # Safety net: no test may perform a real network call.
  config.before do
    allow(Net::HTTP).to receive(:start).and_raise('Real network access is not allowed in tests')
  end
end

def captured_output
  $stdout.string + $stderr.string
end

# Run main.rb in a subprocess with the given ENV; every required input not
# named in `env` is unset. A shim stubs the color helpers when `colored` is
# not installed locally.
def run_main(env, dir)
  shim = File.join(dir, 'color_shim.rb')
  File.write(shim, "class String; %i[red green yellow blue].each { |m| define_method(m) { self } unless method_defined?(m) }; end\n")
  clean_env = REQUIRED_ENV.to_h { |k| [k, nil] }
                          .merge('AC_TESTINIUM_COMPANY_ID' => nil, 'AC_TESTINIUM_ENTERPRISE_BASE_URL' => nil)
                          .merge(env)
  Open3.capture3(clean_env, "ruby -r #{shim} #{MAIN_RB}", chdir: dir)
end

# ─── Tests ────────────────────────────────────────────────────────────────────

RSpec.describe 'main.rb loading' do
  it 'is requireable without running the step or reading ENV' do
    expect(defined?(login)).to eq('method')
    expect($file).to be_nil
    expect($username).to be_nil
    expect($end_time).to be_nil
  end

  it 'keeps the static configuration at top level' do
    expect($SUCCESS_CODE).to eq(200)
    expect(MINUTES_IN_A_DAY).to eq(1440)
    expect($cloud_base_url).to eq('https://testinium.io/')
  end
end

# ─────────────────────────────────────────────────────────────────────────────

RSpec.describe 'ENV validation' do
  around do |example|
    Dir.mktmpdir('env_val_test') do |dir|
      @dir = dir
      example.run
    end
  end

  def valid_env
    {
      'AC_TESTINIUM_APP_PATH' => File.join(@dir, 'MyApp.apk'),
      'AC_TESTINIUM_USERNAME' => 'user',
      'AC_TESTINIUM_PASSWORD' => 'pass',
      'AC_TESTINIUM_PROJECT_ID' => '42',
      'AC_ENV_FILE_PATH' => File.join(@dir, 'env'),
      'AC_TESTINIUM_MAX_API_RETRY_COUNT' => '1',
      'AC_TESTINIUM_TIMEOUT' => '1'
    }
  end

  # Inputs are read in order, so every input before `key` is set to a valid
  # value and the step aborts on `key` before any network call.
  def env_up_to(key)
    valid_env.first(REQUIRED_ENV.index(key)).to_h
  end

  REQUIRED_ENV.each do |key|
    context key do
      it 'fails when missing' do
        _out, err, status = run_main(env_up_to(key), @dir)
        expect(status.exitstatus).not_to eq(0)
        expect(err).to include("Missing #{key}.")
      end

      it 'fails when empty' do
        _out, err, status = run_main(env_up_to(key).merge(key => ''), @dir)
        expect(status.exitstatus).not_to eq(0)
        expect(err).to include("Missing #{key}.")
      end
    end
  end
end

# ─────────────────────────────────────────────────────────────────────────────

RSpec.describe '#env_has_key' do
  around do |example|
    old = ENV['_TEST_VAR']
    example.run
  ensure
    ENV['_TEST_VAR'] = old
  end

  it 'returns the value when the key is set' do
    ENV['_TEST_VAR'] = 'value'
    expect(env_has_key('_TEST_VAR')).to eq('value')
  end

  it 'aborts when the key is missing' do
    ENV.delete('_TEST_VAR')
    expect { env_has_key('_TEST_VAR') }.to raise_error(SystemExit) { |e| expect(e.status).to eq(1) }
    expect(captured_output).to include('Missing _TEST_VAR.')
  end

  it 'aborts when the value is empty' do
    ENV['_TEST_VAR'] = ''
    expect { env_has_key('_TEST_VAR') }.to raise_error(SystemExit)
  end
end

# ─────────────────────────────────────────────────────────────────────────────

RSpec.describe '#get_env_variable' do
  around do |example|
    old = ENV['_TEST_VAR']
    example.run
  ensure
    ENV['_TEST_VAR'] = old
  end

  it 'returns the value when the key is set' do
    ENV['_TEST_VAR'] = 'hello'
    expect(get_env_variable('_TEST_VAR')).to eq('hello')
  end

  it 'returns nil when the key is missing' do
    ENV.delete('_TEST_VAR')
    expect(get_env_variable('_TEST_VAR')).to be_nil
  end

  it 'returns nil when the value is empty' do
    ENV['_TEST_VAR'] = ''
    expect(get_env_variable('_TEST_VAR')).to be_nil
  end
end

# ─────────────────────────────────────────────────────────────────────────────

RSpec.describe '#get_base_url' do
  it 'uses the cloud URL when no enterprise URL is set' do
    $ent_base_url = nil
    expect(get_base_url).to eq('https://testinium.io/Testinium.RestApi/api')
  end

  it 'uses the enterprise URL when set' do
    $ent_base_url = 'https://testinium.example.com/'
    expect(get_base_url).to eq('https://testinium.example.com/Testinium.RestApi/api')
  end

  it 'raises for an invalid enterprise URL' do
    $ent_base_url = 'http://bad host/'
    expect { get_base_url }.to raise_error(URI::InvalidURIError)
  end
end

# ─────────────────────────────────────────────────────────────────────────────

RSpec.describe '#get_parsed_response' do
  it 'parses JSON with symbolized keys' do
    expect(get_parsed_response('{"a":{"b":1}}')).to eq(a: { b: 1 })
  end

  it 'aborts on nil input' do
    expect { get_parsed_response(nil) }.to raise_error(SystemExit)
    expect(captured_output).to include('JSON expected but received')
  end

  it 'aborts on empty input' do
    expect { get_parsed_response('') }.to raise_error(SystemExit)
  end

  it 'aborts on invalid JSON' do
    expect { get_parsed_response('<html>') }.to raise_error(SystemExit)
    expect(captured_output).to include('<html>')
  end
end

# ─────────────────────────────────────────────────────────────────────────────

RSpec.describe '#check_timeout' do
  it 'does nothing before the deadline' do
    $end_time = DateTime.now + 1
    expect { check_timeout }.not_to raise_error
  end

  it 'aborts after the deadline' do
    $end_time = DateTime.now - 1
    expect { check_timeout }.to raise_error(SystemExit)
    expect(captured_output).to include('Timeout exceeded!')
  end

  it 'raises when the deadline is not configured' do
    $end_time = nil
    expect { check_timeout }.to raise_error(StandardError)
  end
end

# ─────────────────────────────────────────────────────────────────────────────

RSpec.describe '#retry_request' do
  before { $end_time = DateTime.now + 1 }

  it 'returns from the caller as soon as the block returns' do
    calls = []
    result = lambda do
      retry_request(3) do |count|
        calls << count
        return :done if count == 2
      end
    end.call
    expect(result).to eq(:done)
    expect(calls).to eq([1, 2])
  end

  it 'aborts after max retries' do
    calls = 0
    expect { retry_request(3) { calls += 1 } }.to raise_error(SystemExit)
    expect(calls).to eq(3)
    expect(captured_output).to include('Max retries exceeded.')
  end

  it 'aborts immediately with zero retries' do
    expect { retry_request(0) { raise 'should not run' } }.to raise_error(SystemExit)
  end

  it 'aborts when the timeout is exceeded before an attempt' do
    $end_time = DateTime.now - 1
    expect { retry_request(3) { raise 'should not run' } }.to raise_error(SystemExit)
    expect(captured_output).to include('Timeout exceeded!')
  end
end

# ─────────────────────────────────────────────────────────────────────────────

RSpec.describe '#send_request' do
  let(:http) { double('http') }
  let(:headers) { { 'Authorization' => 'Bearer t' } }

  before do
    $ent_base_url = nil
    allow(Net::HTTP).to receive(:start).and_yield(http)
    allow(http).to receive(:request) { |req| req }
  end

  it 'sends a GET request over SSL' do
    expect(Net::HTTP).to receive(:start).with('api.example.com', 443, use_ssl: true).and_yield(http)
    req = send_request('get', 'https://api.example.com/x?y=1', headers)
    expect(req).to be_a(Net::HTTP::Get)
    expect(req.path).to eq('/x?y=1')
    expect(req['Authorization']).to eq('Bearer t')
  end

  it 'sends form data for POST' do
    req = send_request('POST', 'https://api.example.com/token', headers, { 'a' => '1', 'b' => '2' })
    expect(req).to be_a(Net::HTTP::Post)
    expect(req.body).to eq('a=1&b=2')
  end

  it 'sends multipart form data for POST when the body contains a file' do
    Dir.mktmpdir do |dir|
      path = File.join(dir, 'MyApp.apk')
      File.write(path, 'binary')
      File.open(path) do |file|
        req = send_request('POST', 'https://api.example.com/file/upload', headers, { 'file' => file, 'isSignRequired' => 'true' })
        expect(req).to be_a(Net::HTTP::Post)
        expect(req.body).to be_nil
        expect(req.content_type).to eq('multipart/form-data')
        expect(req.instance_variable_get(:@body_data)).to eq('file' => file, 'isSignRequired' => 'true')
      end
    end
  end

  it 'sends a POST without body' do
    req = send_request('POST', 'https://api.example.com/token', headers)
    expect(req.body).to be_nil
  end

  it 'sends JSON for PUT' do
    req = send_request('PUT', 'https://api.example.com/x', headers, { k: 'v' })
    expect(req).to be_a(Net::HTTP::Put)
    expect(req.body).to eq('{"k":"v"}')
  end

  it 'sends a PUT without body' do
    req = send_request('PUT', 'https://api.example.com/x', headers)
    expect(req.body).to be_nil
  end

  it 'disables SSL when the enterprise URL is plain http' do
    $ent_base_url = 'http://testinium.local/'
    expect(Net::HTTP).to receive(:start).with('testinium.local', 80, use_ssl: false).and_yield(http)
    send_request('GET', 'http://testinium.local/x', headers)
  end

  it 'raises for an unsupported HTTP method' do
    expect { send_request('DELETE', 'https://api.example.com/x', headers) }
      .to raise_error(RuntimeError, 'Unsupported HTTP method: DELETE')
  end

  it 'raises for a nil method' do
    expect { send_request(nil, 'https://api.example.com/x', headers) }.to raise_error(NoMethodError)
  end
end

# ─────────────────────────────────────────────────────────────────────────────

RSpec.describe '#handle_api_response' do
  it 'returns the parsed body on success' do
    expect(handle_api_response(ok({ a: 1 }), 'logging')).to eq(a: 1)
    expect(captured_output).to include('Logging successful.')
  end

  it 'returns the success code when parsing is disabled' do
    expect(handle_api_response(ok('not json'), 'uploading', false)).to eq(200)
  end

  it 'returns nil and prints the description on 401' do
    expect(handle_api_response(unauthorized({ error_description: 'bad creds' }), 'logging')).to be_nil
    expect(captured_output).to include('Authorization error while logging: bad creds')
  end

  it 'returns nil and prints the message on 4xx' do
    expect(handle_api_response(bad_request({ message: 'oops' }), 'uploading')).to be_nil
    expect(captured_output).to include('Client error while uploading: oops')
  end

  it 'returns nil and prints the body on other errors' do
    expect(handle_api_response(server_error({ x: 1 }), 'uploading')).to be_nil
    expect(captured_output).to include('Unexpected error while uploading')
  end

  it 'raises for a nil response' do
    expect { handle_api_response(nil, 'uploading') }.to raise_error(NoMethodError)
  end

  it 'aborts when a successful body is not JSON' do
    expect { handle_api_response(ok('<html>'), 'logging') }.to raise_error(SystemExit)
  end

  it 'aborts when an error body is not JSON' do
    res = http_response(Net::HTTPBadGateway, 502, 'gateway down')
    expect { handle_api_response(res, 'logging') }.to raise_error(SystemExit)
  end
end

# ─────────────────────────────────────────────────────────────────────────────

RSpec.describe '#login' do
  before { configure_globals }

  it 'returns the access token from the cloud auth endpoint' do
    expect(self).to receive(:send_request) do |method, url, headers, body|
      expect(method).to eq('POST')
      expect(url).to eq('https://account.testinium.com/uaa/oauth/token')
      expect(headers['Authorization']).to start_with('Basic dGVzdGluaXVt')
      expect(body).to eq('grant_type' => 'password', 'username' => 'user', 'password' => 'pass')
      ok({ access_token: 'tok' })
    end
    expect(login).to eq('tok')
  end

  it 'uses the enterprise auth endpoint and token' do
    $ent_base_url = 'https://ent.example.com/'
    expect(self).to receive(:send_request) do |_m, url, headers, _b|
      expect(url).to eq('https://ent.example.com/Testinium.RestApi/oauth/token')
      expect(headers['Authorization']).to eq('Basic Y2xpZW50MTpjbGllbnQx')
      ok({ access_token: 'ent' })
    end
    expect(login).to eq('ent')
  end

  it 'retries after a failed attempt' do
    allow(self).to receive(:send_request).and_return(unauthorized({ error_description: 'x' }), ok({ access_token: 't2' }))
    expect(login).to eq('t2')
  end

  it 'returns nil when the token is missing from a successful response' do
    allow(self).to receive(:send_request).and_return(ok({}))
    expect(login).to be_nil
  end

  it 'aborts when every attempt fails' do
    allow(self).to receive(:send_request).and_return(unauthorized({ error_description: 'bad' }))
    expect { login }.to raise_error(SystemExit)
    expect(captured_output).to include('Max retries exceeded.')
  end
end

# ─────────────────────────────────────────────────────────────────────────────

RSpec.describe '#find_project' do
  before { configure_globals }

  it 'returns the project' do
    expect(self).to receive(:send_request) do |method, url, headers|
      expect(method).to eq('GET')
      expect(url).to eq('https://testinium.io/Testinium.RestApi/api/projects/42')
      expect(headers).to include('Authorization' => 'Bearer tok', 'current-company-id' => '7')
      ok({ id: 42, project_name: 'P' })
    end
    expect(find_project('tok')).to eq(id: 42, project_name: 'P')
    expect(captured_output).to include('Searching for project 42...')
  end

  it 'uses the enterprise URL when set' do
    $ent_base_url = 'https://ent.example.com/'
    expect(self).to receive(:send_request) do |_m, url, _h|
      expect(url).to eq('https://ent.example.com/Testinium.RestApi/api/projects/42')
      ok({ id: 42 })
    end
    find_project('tok')
  end

  it 'sends a nil company header when no company ID is configured' do
    $company_id = nil
    expect(self).to receive(:send_request) do |_m, _u, headers|
      expect(headers['current-company-id']).to be_nil
      ok({ id: 42 })
    end
    find_project('tok')
  end

  it 'retries after a failed attempt' do
    allow(self).to receive(:send_request).and_return(server_error({}), ok({ id: 42 }))
    expect(find_project('tok')).to eq(id: 42)
  end

  it 'aborts when the project is never found' do
    allow(self).to receive(:send_request).and_return(bad_request({ message: 'not found' }))
    expect { find_project('tok') }.to raise_error(SystemExit)
    expect(captured_output).to include('Client error while searching the project: not found')
  end
end

# ─────────────────────────────────────────────────────────────────────────────

RSpec.describe '#upload' do
  around do |example|
    Dir.mktmpdir('upload_test') do |dir|
      @app = File.join(dir, 'MyApp.apk')
      File.write(@app, 'binary')
      example.run
    end
  end

  before { configure_globals('$file' => @app) }

  it 'uploads the file to the cloud endpoint and returns the parsed response' do
    expect(self).to receive(:send_request) do |method, url, headers, form|
      expect(method).to eq('POST')
      expect(url).to eq('https://testinium.io/Testinium.RestApi/api/file/upload')
      expect(headers).to eq('Authorization' => 'Bearer tok', 'current-company-id' => '7')
      expect(form.keys).to eq(%w[file isSignRequired])
      expect(form['file'].path).to eq(@app)
      expect(form['isSignRequired']).to eq('true')
      ok({ file_token: 'ft' })
    end
    expect(upload('tok')).to eq(file_token: 'ft')
    expect(captured_output).to include('Uploading MyApp.apk to Testinium...', 'File upload attempt: 1')
  end

  it 'uses the enterprise endpoint and returns the success code without parsing' do
    $ent_base_url = 'https://ent.example.com/'
    expect(self).to receive(:send_request) do |_m, url, _h, form|
      expect(url).to eq('https://ent.example.com/Testinium.RestApi/api/file/project/42')
      expect(form.keys).to eq(%w[files isSignRequired])
      ok('')
    end
    expect(upload('tok')).to eq(200)
  end

  it 'retries after a failed attempt' do
    allow(self).to receive(:send_request).and_return(server_error({}), ok({ file_token: 'ft' }))
    expect(upload('tok')).to eq(file_token: 'ft')
    expect(captured_output).to include('File upload attempt: 2')
  end

  it 'aborts when every attempt fails' do
    allow(self).to receive(:send_request).and_return(bad_request({ message: 'too big' }))
    expect { upload('tok') }.to raise_error(SystemExit)
    expect(captured_output).to include('Max retries exceeded.')
  end

  it 'raises when the file does not exist' do
    $file = File.join(File.dirname(@app), 'missing.apk')
    expect { upload('tok') }.to raise_error(Errno::ENOENT)
  end
end

# ─────────────────────────────────────────────────────────────────────────────

RSpec.describe '#update_project' do
  before { configure_globals }

  let(:project) do
    {
      id: 42, test_framework: 'APPIUM', test_runner_tool: 'MAVEN', repository_path: 'repo',
      test_file_type: 'JAR', project_name: 'P', ios_app_hash: 'hash'
    }
  end
  let(:file_response) { { file_token: 'ft', meta_data: { bundle: 'com.x' } } }

  it 'updates the project with the Android app' do
    expect(self).to receive(:send_request) do |method, url, headers, dict|
      expect(method).to eq('PUT')
      expect(url).to eq('https://testinium.io/Testinium.RestApi/api/projects/42')
      expect(headers).to eq('Content-Type' => 'application/json', 'Authorization' => 'Bearer tok', 'current-company-id' => '7')
      expect(dict).to include('enabled' => true, 'test_framework' => 'APPIUM', 'project_name' => 'P',
                              android_mobile_app: 'MyApp.apk', android_file_token: 'ft')
      expect(dict).not_to include(:ios_file_token)
      ok({ id: 42 })
    end
    expect(update_project(project, file_response, 'tok')).to be_nil
    expect(captured_output).to include('Android app uploading...', 'Updating the project successful.')
  end

  it 'updates the project with the iOS app' do
    configure_globals('$file_name' => 'MyApp.ipa', '$extension' => '.ipa')
    expect(self).to receive(:send_request) do |_m, _u, _h, dict|
      expect(dict).to include(ios_mobile_app: 'MyApp.ipa', ios_app_hash: 'hash', ios_file_token: 'ft',
                              ios_meta: { bundle: 'com.x' })
      expect(dict).not_to include(:android_file_token)
      ok({ id: 42 })
    end
    update_project(project, file_response, 'tok')
    expect(captured_output).to include('iOS app uploading...')
  end

  it 'sends an empty company header when no company ID is configured' do
    $company_id = nil
    expect(self).to receive(:send_request) do |_m, _u, headers, _d|
      expect(headers['current-company-id']).to eq('')
      ok({ id: 42 })
    end
    update_project(project, file_response, 'tok')
  end

  it 'aborts when the file token is missing' do
    expect(self).not_to receive(:send_request)
    expect { update_project(project, {}, 'tok') }.to raise_error(SystemExit)
    expect(captured_output).to include('Upload error: File token missing.')
  end

  it 'aborts for an unsupported file extension' do
    configure_globals('$file_name' => 'MyApp.zip', '$extension' => '.zip')
    expect(self).not_to receive(:send_request)
    expect { update_project(project, file_response, 'tok') }.to raise_error(SystemExit)
    expect(captured_output).to include('Only .apk and .ipa files are supported.')
  end

  it 'aborts when every attempt fails' do
    allow(self).to receive(:send_request).and_return(server_error({}))
    expect { update_project(project, file_response, 'tok') }.to raise_error(SystemExit)
    expect(captured_output).to include('Max retries exceeded.')
  end
end

# ─────────────────────────────────────────────────────────────────────────────

RSpec.describe '#fetch_app_id' do
  around do |example|
    Dir.mktmpdir('fetch_app_id_test') do |dir|
      @env_file = File.join(dir, 'env')
      example.run
    end
  end

  before { configure_globals('$ent_base_url' => 'https://ent.example.com/', '$env_file_path' => @env_file) }

  let(:env_lines) { File.readlines(@env_file, chomp: true) }
  let(:apps) do
    [
      { id: 1, operating_system: 'ANDROID', created_at: '2024-01-01', mobile_app_name: 'old.apk' },
      { id: 2, operating_system: 'ANDROID', created_at: '2024-03-01', mobile_app_name: 'new.apk' },
      { id: 3, operating_system: 'IOS', created_at: '2024-05-01', mobile_app_name: 'ios.ipa' }
    ]
  end

  it 'writes the latest Android app ID and OS to the env file' do
    expect(self).to receive(:send_request) do |method, url, _h|
      expect(method).to eq('GET')
      expect(url).to eq('https://ent.example.com/Testinium.RestApi/api/projects/42')
      ok({ id: 42, mobile_apps: apps })
    end
    fetch_app_id('tok')
    expect(env_lines).to eq(%w[AC_TESTINIUM_UPLOADED_APP_ID=2 AC_TESTINIUM_APP_OS=Android])
    expect(captured_output).to include('Found latest ANDROID app: ID=2, Name=new.apk')
  end

  it 'writes the latest iOS app ID for an .ipa file' do
    configure_globals('$ent_base_url' => 'https://ent.example.com/', '$env_file_path' => @env_file,
                      '$file_name' => 'MyApp.ipa', '$extension' => '.ipa')
    allow(self).to receive(:send_request).and_return(ok({ mobile_apps: apps }))
    fetch_app_id('tok')
    expect(env_lines).to eq(%w[AC_TESTINIUM_UPLOADED_APP_ID=3 AC_TESTINIUM_APP_OS=Ios])
  end

  it 'aborts for an unsupported file extension before any request' do
    configure_globals('$ent_base_url' => 'https://ent.example.com/', '$env_file_path' => @env_file,
                      '$file_name' => 'MyApp.zip', '$extension' => '.zip')
    expect(self).not_to receive(:send_request)
    expect { fetch_app_id('tok') }.to raise_error(SystemExit)
    expect(captured_output).to include('Only .apk and .ipa files are supported.')
  end

  it 'raises with context when no app matches the OS' do
    allow(self).to receive(:send_request).and_return(ok({ mobile_apps: [apps.last] }))
    expect { fetch_app_id('tok') }.to raise_error(RuntimeError, /No mobile apps found for OS: Android in project 42/)
    expect(File).not_to exist(@env_file)
  end

  it 'raises with context when the project has no apps' do
    allow(self).to receive(:send_request).and_return(ok({ mobile_apps: [] }))
    expect { fetch_app_id('tok') }.to raise_error(RuntimeError, /No mobile apps found/)
  end

  it "raises with context when the project response is missing 'mobile_apps'" do
    allow(self).to receive(:send_request).and_return(ok({ id: 42 }))
    expect { fetch_app_id('tok') }.to raise_error(RuntimeError, /Project 42 response is missing 'mobile_apps'/)
  end

  it 'skips apps without an operating system' do
    allow(self).to receive(:send_request).and_return(ok({ mobile_apps: [{ id: 9 }, apps.first] }))
    fetch_app_id('tok')
    expect(env_lines.first).to eq('AC_TESTINIUM_UPLOADED_APP_ID=1')
  end

  it 'aborts when the project is never found' do
    allow(self).to receive(:send_request).and_return(bad_request({ message: 'not found' }))
    expect { fetch_app_id('tok') }.to raise_error(SystemExit)
  end
end

# ─── Coverage Report ──────────────────────────────────────────────────────────
def print_coverage_report
  return unless defined?(Coverage) && Coverage.running?

  result = begin
    Coverage.result(stop: false, clear: false)
  rescue ArgumentError
    Coverage.result
  end

  main_path = result.keys.find { |p| p && File.expand_path(p) == MAIN_RB }
  return puts("\nCoverage: main.rb not found in results") unless main_path

  data      = result[main_path]
  lines     = data.each_with_index.reject { |c, _| c.nil? }
  total     = lines.size
  covered   = lines.count { |c, _| c.to_i > 0 }
  pct       = total.positive? ? (covered * 100.0 / total).round(1) : 100.0
  uncovered = lines.select { |c, _| c.to_i == 0 }.map { |_, i| i + 1 }

  color = pct == 100 ? "\e[32;1m" : pct >= 80 ? "\e[33m" : "\e[31m"
  bar_filled = (pct / 5).round
  bar = "\e[32m" + '█' * bar_filled + "\e[90m" + '░' * (20 - bar_filled) + "\e[0m"

  puts "\n\e[90m#{'═' * 72}\e[0m"
  puts '  Coverage Report'
  puts "\e[90m#{'─' * 72}\e[0m"
  puts "  main.rb  #{bar}  #{color}#{pct}%\e[0m  (#{covered}/#{total} lines)"
  if uncovered.any? && uncovered.size <= 20
    puts "  Uncovered lines: \e[90m#{uncovered.join(', ')}\e[0m"
  elsif uncovered.any?
    puts "  Uncovered lines: \e[90m#{uncovered.first(15).join(', ')} … (+#{uncovered.size - 15} more)\e[0m"
  end
  puts "\e[90m#{'═' * 72}\e[0m"
end

# ─── Runner ───────────────────────────────────────────────────────────────────
if __FILE__ == $PROGRAM_NAME
  RSpec.configure do |config|
    config.add_formatter ReadableFormatter
    config.color        = true
    config.order        = :defined
  end

  exit_code = RSpec::Core::Runner.run(['--order', 'defined'])
  print_coverage_report
  exit exit_code
end
