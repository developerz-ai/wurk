# frozen_string_literal: true

require 'test_helper'
require 'prism'

# Ruby 3.3.0 refuses to load a file in which an anonymous block (`def call(&)`) is
# passed on from inside another block (https://bugs.ruby-lang.org/issues/20090). The
# gemspec allows 3.3.0 and no CI leg runs it.
class AnonymousBlockTest < Minitest::Test
  ROOT = File.expand_path('../..', __dir__)

  class Finder < Prism::Visitor
    attr_reader :lines

    def initialize
      super
      @blocks = 0
      @lines = []
    end

    def visit_def_node(node)
      outer = @blocks
      @blocks = 0
      super
    ensure
      @blocks = outer
    end

    def visit_block_node(node) = inside_a_block { super }
    def visit_lambda_node(node) = inside_a_block { super }

    def visit_block_argument_node(node)
      @lines << node.location.start_line if node.expression.nil? && @blocks.positive?
      super
    end

    private

    def inside_a_block
      @blocks += 1
      yield
    ensure
      @blocks -= 1
    end
  end

  def test_no_file_passes_an_anonymous_block_on_from_inside_a_block
    files = Dir.glob('{lib,app,config,exe,ecosystem}/**/*.rb', base: ROOT)
    found = files.flat_map { |file| lines(File.read(File.join(ROOT, file))).map { |line| "#{file}:#{line}" } }

    assert_operator files.size, :>, 100
    assert_empty found, 'name the block (`&block`)'
  end

  def test_the_search_finds_one
    assert_equal [2], lines("def a(&)\n  b { c(&) }\n  d(&)\nend\n")
  end

  private

  def lines(source) = Finder.new.tap { |finder| Prism.parse(source).value.accept(finder) }.lines
end
