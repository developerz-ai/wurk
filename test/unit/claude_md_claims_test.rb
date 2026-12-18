# frozen_string_literal: true

require 'minitest/autorun'
require 'tmpdir'
require 'fileutils'

# Guards claims in CLAUDE.md the same way readme_claims_test.rb gates
# README.md and llms_txt_test.rb gates llms.txt: any sidekiq-* gem claimed
# to pass its suite against Wurk (or to run in CI against Wurk) must point
# at a harness on disk (test/ecosystem/<gem>/PIN). CLAUDE.md is an agent
# steering file, so the bar is the same — a future edit that introduces a
# false claim about a third-party gem's test suite running against Wurk
# should fail this gate, not slip into the file unnoticed. Reads files and
# touches no Redis or shared state.
class ClaudeMdClaimsTest < Minitest::Test
  parallelize_me!

  ROOT = File.expand_path('../..', __dir__)
  CLAUDE_MD = File.join(ROOT, 'CLAUDE.md')
  # The root guide links here for the full architecture index; that table, not
  # the root guide, is the agent-facing file map.
  LIB_CLAUDE_MD = File.join(ROOT, 'lib', 'CLAUDE.md')

  # Variants used by CLAUDE.md today: "passes its own test suite against
  # Wurk". Future drift in any "[verb] <word> own test suite against Wurk"
  # phrasing also triggers this regex, so the gate holds as the file
  # evolves. The README/llms.txt alternatives ("in CI", "in the
  # `ecosystem` CI job", "on every push") are included so a copy-paste from
  # those files into CLAUDE.md is gated here too. Tracked additions phrase
  # themselves as "tracked in ..." and do not trigger this regex.
  # The `\[?` allows the job name to appear as a markdown link
  # ("in the [`ecosystem` CI job](...)"), the form README.md:300 uses.
  CI_CLAIM = /\b(?:passes? \w+ own test suite against Wurk|in CI|in the \[?`ecosystem` CI job|on every push)\b/

  TABLE_HEADER = %w[Layer Owns Path].freeze
  # A relative filesystem path with at least one slash. Prose backticks in the
  # table are CLI invocations (`wurk boot-check`, `preflight --app`) with spaces,
  # so they never match. A wildcard stays a path and is expanded with Dir.glob.
  PATH_TOKEN = %r{\A[\w.*?\[\]{}!,+-]+/[\w./*?\[\]{}!,+-]*\z}

  def setup
    @text = File.read(CLAUDE_MD)
  end

  def test_every_sidekiq_gem_claimed_to_pass_against_wurk_has_a_pin
    # If CLAUDE.md claims a sidekiq-* gem passes its suite against Wurk
    # (or runs in CI against Wurk), the claim has to be backed by a
    # harness on disk (test/ecosystem/<gem>/PIN) — otherwise the doc is
    # making a promise CI doesn't keep. Only gems that appear up to the
    # end of the CI_CLAIM match are considered; tracked lists that follow
    # the claim on the same line (e.g. "sidekiq-cron passes ...; the rest
    # (sidekiq-foo, sidekiq-bar) are tracked in ...") are not CI claims.
    claimed = @text.lines.flat_map do |line|
      match = CI_CLAIM.match(line)
      next [] unless match

      line[0...match.end(0)].scan(/sidekiq-[\w-]+/)
    end.uniq

    missing = claimed.reject { |gem| File.file?(File.join(ROOT, 'test', 'ecosystem', gem, 'PIN')) }

    assert_empty missing,
                 'CLAUDE.md claims these pass against Wurk but no test/ecosystem/<gem>/PIN ' \
                 "exists on disk: #{missing.join(', ')}"
  end

  def test_every_indexed_architecture_path_exists_on_disk
    assert_architecture_paths_exist(File.read(LIB_CLAUDE_MD))
  end

  def test_a_stale_architecture_path_fails_and_names_the_path
    Dir.mktmpdir do |root|
      FileUtils.mkdir_p(File.join(root, 'lib/wurk'))
      File.write(File.join(root, 'lib/wurk/engine.rb'), '')
      stale = 'lib/wurk/this_file_was_renamed.rb'

      assert_empty architecture_path_problems(architecture_table('lib/wurk/engine.rb'), root: root)

      text = architecture_table("lib/wurk/engine.rb`, `#{stale}")
      error = assert_raises(Minitest::Assertion) { assert_architecture_paths_exist(text, root: root) }
      assert_includes error.message, stale
    end
  end

  def test_glob_patterns_are_all_checked
    Dir.mktmpdir do |root|
      FileUtils.mkdir_p(File.join(root, 'lib/wurk'))
      File.write(File.join(root, 'lib/wurk/engine.rb'), '')
      %w[lib/wurk/removed?.rb lib/wurk/removed[ab].rb lib/wurk/{absent,missing}.rb */removed.rb].each do |stale|
        text = architecture_table("lib/wurk/engine.rb`, `#{stale}")
        error = assert_raises(Minitest::Assertion) { assert_architecture_paths_exist(text, root: root) }
        assert_includes error.message, stale
      end
      %w[lib/wurk/engin?.rb lib/wurk/engin[ef].rb lib/wurk/{engine,missing}.rb].each do |pattern|
        assert_empty architecture_path_problems(architecture_table(pattern), root: root)
      end
    end
  end

  def test_bare_table_row_does_not_hide_later_rows
    text = "#{architecture_table('lib/wurk/engine.rb')}Engine\nOther | Owns | `lib/wurk/missing.rb`\n\n"
    problems = architecture_path_problems(text)

    assert(problems.any? { |problem| problem.include?('Engine') && problem.include?('Path') })
    assert(problems.any? { |problem| problem.include?('lib/wurk/missing.rb') })
  end

  def test_escaped_pipe_in_table_cell_is_not_a_delimiter
    text = "| Layer | Owns | Path |\n|---|---|---|\n| Engine | Input \\| output | `lib/wurk/engine.rb` |\n"

    assert_empty architecture_path_problems(text)
  end

  def test_table_rows_accept_optional_outer_pipes
    Dir.mktmpdir do |root|
      FileUtils.mkdir_p(File.join(root, 'lib/wurk'))
      File.write(File.join(root, 'lib/wurk/engine.rb'), '')
      ['Engine | Dashboard | `lib/wurk/missing.rb`',
       '| Engine | Dashboard | `lib/wurk/missing.rb`',
       'Engine | Dashboard | `lib/wurk/missing.rb` |'].each do |row|
        text = architecture_table('lib/wurk/engine.rb') + "#{row}\n"
        error = assert_raises(Minitest::Assertion) { assert_architecture_paths_exist(text, root: root) }
        assert_includes error.message, 'lib/wurk/missing.rb'
      end
    end
  end

  def test_a_missing_or_empty_path_column_cannot_pass_silently
    no_column = <<~MD
      | Layer | Owns |
      |---|---|
      | Engine | Dashboard mount | `lib/wurk/engine.rb` |
    MD
    empty_column = <<~MD
      | Layer | Owns | Path |
      |---|---|---|
      | Engine | Dashboard mount |  |
    MD

    [no_column, empty_column].each do |text|
      error = assert_raises(Minitest::Assertion) { assert_architecture_paths_exist(text) }
      assert_match(/Path column|header/, error.message)
    end
  end

  def test_backticks_outside_the_path_column_are_not_indexed
    text = <<~MD
      | Layer | Owns | Path |
      |---|---|---|
      | Ops | `lib/wurk/old_command.rb`, `wurk health` | `lib/wurk/cli.rb`, `wurk boot-check` |
    MD

    assert_empty architecture_path_problems(text)
  end

  private

  def architecture_table(path_cell)
    <<~MD
      # lib/ - layers and ownership

      | Layer | Owns | Path |
      |---|---|---|
      | Engine | Dashboard mount, asset path | `#{path_cell}` |
    MD
  end

  def assert_architecture_paths_exist(text, root: ROOT)
    problems = architecture_path_problems(text, root: root)

    assert_empty problems,
                 "lib/CLAUDE.md architecture index points at missing paths:\n#{problems.join("\n")}"
  end

  # Returns one string per problem so the test names the stale path and the row
  # that cites it. The header and every Path cell are checked explicitly: a
  # renamed column or an empty cell must not turn the gate into a no-op.
  def architecture_path_problems(text, root: ROOT)
    lines = text.lines
    header = lines.find_index { |line| table_cells(line) == TABLE_HEADER }
    return ['architecture table header (`| Layer | Owns | Path |`) is missing'] unless header

    rows = lines.drop(header + 2).take_while { |line| !line.strip.empty? }
    return ['architecture table has no data rows'] if rows.empty?

    rows.each_with_index.flat_map { |line, index| architecture_row_problems(line, index, root) }
  end

  def architecture_row_problems(line, index, root)
    cells = table_cells(line)
    label = cells[0].to_s.empty? ? "row #{index + 1}" : cells[0]
    return ["architecture table row #{label} has a missing Path column"] if cells.length < 3
    return ["architecture table row #{label} has #{cells.length} columns, expected 3"] if cells.length > 3
    return ["architecture table row #{label} has an empty Path column"] if cells[2].strip.empty?

    paths = cells[2].scan(/`([^`]+)`/).flatten.select { |token| repo_path_token?(token) }
    if paths.empty?
      ["architecture table row #{label} names no repository path in its Path column"]
    else
      paths.reject { |path| path_exists?(path, root) }
           .map { |path| "#{path} (architecture table row #{label})" }
    end
  end

  def table_cells(line)
    parts = line.strip.split(/(?<!\\)(?:\\\\)*\K\|/, -1)
    parts.shift if parts.first == ''
    parts.pop if parts.last == ''
    parts.map(&:strip)
  end

  def repo_path_token?(token)
    PATH_TOKEN.match?(token) && !token.split('/').include?('..')
  end

  def path_exists?(path, root)
    full = File.join(root, path)
    path.match?(/[*?\[\]{}]/) ? Dir.glob(full).any? : File.exist?(full)
  end
end
