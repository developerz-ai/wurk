# frozen_string_literal: true

require 'minitest/autorun'
require 'open3'
require 'tmpdir'

# bin/setup provisions the private Redis endpoint that bin/check grades as a
# precondition. It used to do that LAST, so a frontend build failure on a fresh
# box aborted setup before Redis existed and the gate reported exit 75 instead
# of the build error. These tests drive the real script with stubbed tools: they
# prove Redis is up before the build, that the build runs with the pinned
# toolchain and a frozen lockfile, and that a real build failure still fails
# setup loudly. No real bun, mise, bundle or Redis is touched.
class BinSetupTest < Minitest::Test
  ROOT = File.expand_path('../..', __dir__)
  SCRIPT = File.join(ROOT, 'bin', 'setup')
  BASH = %w[/bin/bash /usr/bin/bash].find { |path| File.executable?(path) }

  def setup
    skip 'bash is not installed on this box' unless BASH

    @root = Dir.mktmpdir('bin-setup-test')
    FileUtils.mkdir_p(File.join(@root, 'bin'))
    FileUtils.mkdir_p(File.join(@root, 'frontend'))
    File.write(File.join(@root, 'mise.toml'), "[tools]\n")
    FileUtils.cp(SCRIPT, File.join(@root, 'bin', 'setup'))
    @stubs = File.join(@root, 'stubs')
    FileUtils.mkdir_p(@stubs)
    @calls = File.join(@root, 'calls.log')
    write_stub('mise', <<~BASH)
      printf '%s\\n' "mise $*" >> "$CALLS"
      case "$1" in
        env) echo ':' ;;
        exec) shift; [ "$1" = -- ] && shift; exec "$@" ;;
      esac
    BASH
    write_stub('bundle', 'printf "%s\\n" "bundle $*" >> "$CALLS"')
    write_stub('bun', <<~BASH)
      printf '%s\\n' "bun $*" >> "$CALLS"
      if [ -n "${BUN_INSTALL_FAIL:-}" ] && [ "$1" = install ]; then
        echo 'frozen lockfile install failed' >&2
        exit 1
      fi
      if [ -n "${BUN_BUILD_FAIL:-}" ] && [ "$1" = run ] && [ "$2" = build ]; then
        echo 'error: script "build" exited with code 1' >&2
        exit 1
      fi
      if [ -n "${BUN_BUILD_SLOW:-}" ] && [ "$1" = run ] && [ "$2" = build ]; then
        sleep "$BUN_BUILD_SLOW"
      fi
    BASH
    write_stub('bin/rake', <<~BASH)
      printf '%s\\n' "rake $*" >> "$CALLS"
      if [ "$1" = frontend:build ]; then bun run build; fi
    BASH
    FileUtils.cp(File.join(@stubs, 'bin', 'rake'), File.join(@root, 'bin', 'rake'))
    write_stub('bin/redis', <<~BASH)
      printf '%s\\n' "redis $*" >> "$CALLS"
      case "$1" in
        up) echo ready ;;
        url) echo redis://127.0.0.1:6380 ;;
        env) echo 'export REDIS_URL=redis://127.0.0.1:6380' ;;
      esac
    BASH
    write_stub('bin/dummy-bundle', 'printf "%s\\n" "dummy-bundle" >> "$CALLS"')
    FileUtils.cp(File.join(@stubs, 'bin', 'redis'), File.join(@root, 'bin', 'redis'))
    FileUtils.cp(File.join(@stubs, 'bin', 'dummy-bundle'), File.join(@root, 'bin', 'dummy-bundle'))
  end

  def teardown
    FileUtils.remove_entry(@root) if @root && File.directory?(@root)
  end

  def test_private_redis_is_provisioned_before_the_frontend_build
    out, err, status = run_setup('BUN_BUILD_FAIL' => '1')

    refute_equal 0, status.exitstatus, "a failed build must fail setup:\n#{out}\n#{err}"
    assert_match(/script "build" exited with code 1/, err,
                 'the real build error must reach the caller')
    assert_operator calls.index('redis up'), :<,
                    calls.index('mise exec -- bin/rake frontend:build'),
                    'Redis must be up before the frontend build can fail'
  end

  def test_happy_path_runs_the_pinned_toolchain_and_frozen_lockfile
    out, err, status = run_setup

    assert_equal 0, status.exitstatus, "setup must succeed:\n#{out}\n#{err}"
    assert_includes calls, 'mise install'
    assert_includes calls, 'mise env -s bash'
    assert_includes calls, 'mise exec -- bun install --frozen-lockfile'
    assert_includes calls, 'mise exec -- bin/rake frontend:build'
    assert_includes calls, 'redis up'
  end

  def test_private_redis_is_provisioned_before_a_failed_install
    _out, err, status = run_setup('BUN_INSTALL_FAIL' => '1')

    refute_equal 0, status.exitstatus
    assert_includes err, 'frozen lockfile install failed'
    assert_includes calls, 'redis up'
    assert_includes calls, 'bun install --frozen-lockfile'
    assert_operator calls.index('redis up'), :<, calls.index('bun install --frozen-lockfile')
    refute_includes calls, 'mise exec -- bin/rake frontend:build'
  end

  def test_genuine_build_failure_still_fails_setup
    _out, err, status = run_setup('BUN_BUILD_FAIL' => '1')

    refute_equal 0, status.exitstatus
    assert_match(/error: script "build" exited with code 1/, err,
                 'a build failure must not be silenced or skipped')
    assert_includes err, 'bin/rake frontend:build', 'setup must explain how to rerun the failed build'
    refute_includes err, 'exit 75', 'setup must not launder the failure into a precondition error'
  end

  # A build that merely takes longer must not be confused with a broken one:
  # a hard-coded timeout here would turn a slow box's good build into a red
  # setup and leave the Redis precondition unmet for the gate.
  def test_a_slow_successful_build_still_finishes_setup
    out, err, status = run_setup('BUN_BUILD_SLOW' => '1')

    assert_equal 0, status.exitstatus, "setup must wait for the build:\n#{out}\n#{err}"

    assert_includes calls, 'redis up'
  end

  private

  def run_setup(extra_env = {})
    env = {
      'PATH' => "#{@stubs}:#{ENV.fetch('PATH')}",
      'CALLS' => @calls,
      'COVERAGE' => nil,
      'WURK_HOOKS_OFF' => '1'
    }.merge(extra_env)
    Open3.capture3(env, BASH, File.join(@root, 'bin', 'setup'), chdir: @root)
  end

  def calls
    File.exist?(@calls) ? File.readlines(@calls, chomp: true) : []
  end

  def write_stub(name, body)
    path = File.join(@stubs, name)
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, "#!/usr/bin/env bash\nset -euo pipefail\n#{body}")
    File.chmod(0o755, path)
  end
end
