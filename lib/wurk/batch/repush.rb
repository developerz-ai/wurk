# frozen_string_literal: true

module Wurk
  class Batch
    # Pushing a job that already exists: a promotion, a limiter's reschedule, a retry
    # by hand. When client middleware halts such a push the job is gone, and its batch
    # has to stop waiting for it (Batch.release_dropped). Unless the middleware pushed
    # the job itself, to put it off: then it is as much in its batch as before.
    module Repush
      KEY = :wurk_batch_repushed

      # Halted, and the same jid was written during the push.
      PUT_OFF = :put_off

      class << self
        # Yields to push `job`. Returns the block's value, nil when middleware halted
        # it, or PUT_OFF. Only a job with a batch is watched: nobody waits for others.
        def push(job)
          return yield || nil unless job['bid']

          outer = Thread.current[KEY]
          written = Thread.current[KEY] = []
          begin
            result = yield
          ensure
            Thread.current[KEY] = outer
          end
          result || (PUT_OFF if written.include?(job['jid']))
        end

        # {Client} names every batched payload it writes.
        def note(payload)
          Thread.current[KEY]&.push(payload['jid'])
        end
      end
    end
  end
end
