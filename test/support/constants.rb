# frozen_string_literal: true

module Wurk
  module Test
    # Runs the block with constants of `owner` replaced. A child forked inside the block
    # keeps the replacement, so a test can run the real loop of a real process on a
    # shorter interval than production's without that interval becoming an option.
    def self.with_constants(owner, **values)
      originals = values.to_h { |name, _| [name, owner.const_get(name, false)] }
      swap_constants(owner, values)
      yield
    ensure
      swap_constants(owner, originals) if originals
    end

    def self.swap_constants(owner, values)
      values.each do |name, value|
        owner.send(:remove_const, name)
        owner.const_set(name, value)
      end
    end
    private_class_method :swap_constants
  end
end
