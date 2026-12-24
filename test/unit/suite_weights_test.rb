# frozen_string_literal: true

require_relative '../test_helper'

# The weights only do their job if they name files that exist and classes find theirs.
class SuiteWeightsTest < Wurk::Test::UnitCase
  WEIGHTS = Wurk::Test::SuiteWeights

  def test_every_weighted_file_exists
    missing = WEIGHTS::SECONDS.keys.reject { |file| File.file?(File.join(WEIGHTS::ROOT, file)) }

    assert_empty missing, 'renamed or deleted: update SECONDS in test/support/suite_weights.rb'
  end

  def test_a_class_finds_the_file_it_is_written_in
    assert_equal 'test/unit/suite_weights_test.rb', WEIGHTS.file_of(self.class.name)
    assert_nil WEIGHTS.file_of(Class.new.name)
  end
end
