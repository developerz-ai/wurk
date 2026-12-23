# frozen_string_literal: true

require 'minitest/autorun'
require 'fileutils'
require 'open3'
require 'socket'
require 'tmpdir'

# bin/doctor against a small copy of the checkout and stub tools, so its answers do not
# depend on what this machine has installed.
class BinDoctorTest < Minitest::Test
  parallelize_me!

  ROOT = File.expand_path('../..', __dir__)
  TOOLS = { 'bundle' => 'exit 0', 'bun' => 'echo 1.5.0', 'node' => 'echo v24.1.0', 'docker' => 'exit 1',
            'redis-server' => 'echo "Redis server v=6.2.0 sha=0"' }.freeze

  def setup
    @dir = Dir.mktmpdir('doctor')
    @server = TCPServer.new('127.0.0.1', 0)
    copy('bin/doctor', 'mise.toml', 'lib/wurk/version.rb', '.github/workflows/test.yml')
    write('test/dummy/db/test.sqlite3', '')
    write('vendor/assets/dashboard/wurk-manifest.json', %({ "version": "#{version}" }))
    TOOLS.each { |name, body| stub(name, body) }
    stub('ruby', '[ "${2#*<=>}" = "$2" ] && printf 4.0.10 || printf true')
  end

  def teardown
    @server.close
    FileUtils.rm_rf(@dir)
  end

  def test_a_ready_machine_passes_and_differences_are_only_noted
    stub('bun', 'echo 1.4.0')
    out, status = doctor

    assert_equal 0, status, out
    assert_match(/✓ ruby +4\.0\.10/, out)
    assert_match(/✓ node +24\.1\.0/, out)
    assert_match(/– bun +1\.4\.0, CI runs #{Regexp.escape(pin('bun'))}/, out)
    assert_match(/– redis-server +6\.2\.0: /, out)
    refute_includes out, '✗ redis'
  end

  def test_what_the_gate_needs_makes_it_exit_75
    { 'bundle' => ['[ "$1" != check ]', /✗ gems/] }.each do |tool, (body, line)|
      stub(tool, body)
      out, status = doctor

      assert_equal 75, status, out
      assert_match line, out
    end
  end

  def test_a_bundle_of_another_version_and_a_missing_database_are_named
    write('vendor/assets/dashboard/wurk-manifest.json', '{ "version": "0.0.1" }')
    FileUtils.rm(File.join(@dir, 'test/dummy/db/test.sqlite3'))
    out, status = doctor

    assert_equal 75, status, out
    assert_match(/✗ dashboard .*frontend:build/, out)
    assert_match(%r{✗ dummy app .*bin/dummy-bundle}, out)
  end

  def test_a_redis_that_is_down_is_named_without_its_password
    port = @server.addr[1]
    @server.close
    @server = TCPServer.new('127.0.0.1', 0)
    out, status = doctor('REDIS_URL' => "redis://user:hunter2@127.0.0.1:#{port}/0")

    assert_equal 75, status, out
    assert_match(/✗ redis +nothing answers on 127\.0\.0\.1:#{port}/, out)
    refute_includes out, 'hunter2'
  end

  # The pins are read out of files other people edit; an empty one compares with nothing.
  def test_every_pin_it_compares_with_is_found
    %w[actionlint zizmor].each { |tool| stub(tool, 'echo "x 0.0.0"') }
    out, = doctor
    wanted = out.scan(/CI runs ([^:]*):/).flatten

    assert_operator wanted.size, :>=, 2, out
    assert_empty wanted.grep_v(/\A\d+(\.\d+)*\z/), out
  end

  private

  def doctor(env = {})
    env = { 'PATH' => "#{@dir}/stubs:#{ENV.fetch('PATH')}",
            'REDIS_URL' => "redis://127.0.0.1:#{@server.addr[1]}/0" }.merge(env)
    out, status = Open3.capture2e(env, File.join(@dir, 'bin/doctor'))
    [out, status.exitstatus]
  end

  def version = File.read(File.join(ROOT, 'lib/wurk/version.rb'))[/VERSION = '(.+)'/, 1]
  def pin(tool) = File.read(File.join(ROOT, 'mise.toml'))[/^#{tool} = "(.+)"/, 1]

  def copy(*files)
    files.each do |file|
      write(file, File.read(File.join(ROOT, file)))
      FileUtils.cp(File.join(ROOT, file), File.join(@dir, file), preserve: true)
    end
  end

  def write(file, body)
    FileUtils.mkdir_p(File.dirname(File.join(@dir, file)))
    File.write(File.join(@dir, file), body)
  end

  def stub(name, body)
    write("stubs/#{name}", "#!/bin/bash\n#{body}\n")
    File.chmod(0o755, File.join(@dir, 'stubs', name))
  end
end
