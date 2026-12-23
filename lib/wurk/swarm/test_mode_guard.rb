# frozen_string_literal: true

module Wurk
  class Swarm
    # The guard is not the supervisor's: `wurk` and an embedded worker run it too,
    # and naming it through Swarm would load the whole supervisor for them.
    TestModeGuard = Wurk::TestModeGuard
  end
end
