# frozen_string_literal: true

require 'open3'

# What `bin/check changed` runs: the part of the gate a set of changed files can break,
# as far as names can tell. It rounds up. A file it cannot match to tests costs the whole
# unit layer, never silence, and it is the inner loop only: the gate is `bin/check`.
module ChangedChecks
  ROOT = File.expand_path('..', __dir__)
  RUBY = %r{\.(?:rb|rake|ru|gemspec)\z|\A(?:Rakefile|Gemfile|exe/)}
  LAYERS = %r{\Atest/(?:unit|integration|engine)/.+_test\.rb\z}
  ORACLES = %r{\Atest/(?:parity|conformance)/}
  # Read by nothing but the tests in test/guards.txt, as in test.yml's `code` filter.
  GUARDED = %r{\A(?:docs|\.dz|\.claude|\.github|\.devin|clients|examples)/|
               \A(?:[^/]+\.md|LICENSE|\.editorconfig|\.yardopts)\z}x

  module_function

  STAGES = %w[rubocop tests guards unit parity frontend python typescript].freeze

  # stage => its files (empty: the stage takes none), in the order to run them.
  def plan(changed, tests)
    wanted = Hash.new { |stages, name| stages[name] = [] }
    changed.flat_map { |file| stages_for(file, tests) }.each { |name, files| wanted[name] |= files }
    ruby = changed.grep(RUBY)
    wanted['rubocop'] = ruby if ruby.any?
    drop_what_the_unit_layer_holds(wanted) if wanted.key?('unit')
    wanted.slice(*STAGES)
  end

  # Every unit test and all but one of the guards.
  def drop_what_the_unit_layer_holds(wanted)
    wanted.delete('guards')
    rest = wanted.delete('tests').to_a.grep_v(%r{\Atest/unit/})
    wanted['tests'] = rest if rest.any?
  end

  def stages_for(file, tests)
    case file
    when LAYERS then [['tests', [file]]]
    when ORACLES then [['parity', []]]
    when %r{\Afrontend/} then [['frontend', []]]
    when %r{\Aclients/python/} then [['python', []], ['guards', []]]
    when %r{\Aclients/typescript/} then [['typescript', []], ['guards', []]]
    when 'docs/api/openapi.yaml' then [['typescript', []], ['python', []], ['guards', []]]
    when GUARDED then [['guards', []]]
    when %r{\A(?:lib|app)/} then [*code_stages(file, tests), ['parity', []]]
    else code_stages(file, tests)
    end
  end

  def code_stages(file, tests)
    found = tests_named_after(file, tests)
    found.empty? ? [['unit', []]] : [['tests', found]]
  end

  # lib/wurk/health.rb => health_test.rb, health_probe_test.rb, ...; bin/check =>
  # bin_check_redis_url_test.rb. Helpers and fixtures under test/ reach too far to guess.
  def tests_named_after(file, tests)
    return [] if file.start_with?('test/')

    stem = File.basename(file, '.*').tr('-', '_')
    stem = "bin_#{stem}" if file.start_with?('bin/')
    tests.select { |test| "_#{File.basename(test, '_test.rb')}_".include?("_#{stem}_") }
  end

  # Everything that differs from where this branch left main: commits, edits and new files.
  def changed_files(root = ROOT)
    base = %w[origin/main main].lazy.filter_map { |ref| git(root, 'merge-base', 'HEAD', ref) }.first
    raise 'no origin/main or main to compare with' unless base

    diff = git(root, 'diff', '--name-only', '--diff-filter=d', base.strip) or raise 'git diff failed'
    new_files = git(root, 'ls-files', '--others', '--exclude-standard') or raise 'git ls-files failed'
    (diff.lines(chomp: true) + new_files.lines(chomp: true)).uniq.sort
  end

  def git(root, *)
    out, _err, status = Open3.capture3('git', *, chdir: root)
    out if status.success?
  end

  def tests(root = ROOT) = Dir.glob('test/{unit,integration,engine}/**/*_test.rb', base: root).sort
end

if $PROGRAM_NAME == __FILE__
  ChangedChecks.plan(ChangedChecks.changed_files, ChangedChecks.tests).each do |stage, files|
    puts [stage, *files].join("\t")
  end
end
